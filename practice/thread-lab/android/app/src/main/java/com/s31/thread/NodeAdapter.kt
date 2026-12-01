package com.s31.thread

import android.view.LayoutInflater
import android.view.ViewGroup
import android.widget.TextView
import androidx.recyclerview.widget.RecyclerView

class NodeAdapter : RecyclerView.Adapter<NodeAdapter.ViewHolder>() {

    private val items = mutableListOf<ThreadNode>()

    fun submit(nodes: List<ThreadNode>) {
        items.clear()
        items.addAll(nodes)
        notifyDataSetChanged()
    }

    override fun onCreateViewHolder(parent: ViewGroup, viewType: Int): ViewHolder {
        val view = LayoutInflater.from(parent.context)
            .inflate(R.layout.item_node, parent, false)
        return ViewHolder(view)
    }

    override fun onBindViewHolder(holder: ViewHolder, position: Int) {
        val node = items[position]
        holder.name.text = node.name
        holder.role.text = node.role
        holder.rloc.text = holder.rloc.context.getString(
            R.string.node_rloc_format, node.rloc16,
        )
        holder.extaddr.text = holder.extaddr.context.getString(
            R.string.node_extaddr_format, node.extaddr,
        )
    }

    override fun getItemCount(): Int = items.size

    class ViewHolder(view: android.view.View) : RecyclerView.ViewHolder(view) {
        val name: TextView = view.findViewById(R.id.nodeName)
        val role: TextView = view.findViewById(R.id.nodeRole)
        val rloc: TextView = view.findViewById(R.id.nodeRloc)
        val extaddr: TextView = view.findViewById(R.id.nodeExtaddr)
    }
}
